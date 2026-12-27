#!/usr/bin/env node
// The pilot report (docs/pilot.md): for every store, is there enough data, are the findings acted on, and has any
// value been measured? Read-only, with the admin DATABASE_URL (the operator's view across stores; nothing of a
// customer is printed: counts and sums only).
//
//   npm run pilot:report                    # every active store
//   npm run pilot:report -- --out report.md # also write it as Markdown
import { writeFileSync } from 'node:fs';
import { databaseUrl } from './lib/db-guard.mjs';
import { isMain } from './lib/is-main.mjs';

/** The pilot's bar at week 8 (docs/pilot.md); the report says which ones a store meets. */
export const BAR = { invoices30: 30, identifiedPct: 60, decisions: 3, weeks: 8 };

const fa = (n) => Number(n ?? 0).toLocaleString('fa-IR', { maximumFractionDigits: 0 });

/** What to do about one store (pure, tested): the first thing in the way, in the order it blocks the next. */
export function pilotVerdict(s) {
  const out = [];
  const slow=['project','rare','once'].includes(s.mode);
  const sparse=slow || s.mode==='cold';
  if(sparse) {
    out.push({ok:null,text:`در ۳۰ روز، ${fa(s.invoices30)} فاکتور و ${fa(s.leads)} درخواست ثبت شد. ${fa(s.followed)} درخواست پیگیری شد. ${fa(s.converted)} مشتری پس از درخواست خرید کردند. این تعداد به‌تنهایی معیار موفقیت نیست.`});
    if (s.overdue>0) out.push({ok:false,text:`${fa(s.overdue)} پیگیری عقب افتاده`,todo:'وعده‌های پاسخ به مشتری را بررسی کنید'});
  }
  else if (s.invoices30 < BAR.invoices30) out.push({ ok: false, text: `فروش ثبت‌شده کم است (${fa(s.invoices30)} فاکتور در ۳۰ روز؛ دست‌کم ${fa(BAR.invoices30)})`, todo: 'ثبت هر فروش را با فروشنده تمرین کنید (/sell) یا اتصال فروشگاه اینترنتی را برقرار کنید' });
  else out.push({ ok: true, text: `${fa(s.invoices30)} فاکتور معتبر در ۳۰ روز` });
  if (sparse && s.invoices30>0) out.push({ok:null,text:`${fa(s.identifiedPct)}٪ فاکتورها با مشتری ثبت شده‌اند. برای خرید یک‌باره، نتیجه استعلام و معرفی را بررسی کنید.`});
  else if (s.invoices30 > 0 && s.identifiedPct < BAR.identifiedPct) out.push({ ok: false, text: `فقط ${fa(s.identifiedPct)}٪ فروش‌ها به مشتری وصل است (دست‌کم ${fa(BAR.identifiedPct)}٪)`, todo: 'پرسیدن شماره مشتری هنگام فروش' });
  else if (s.invoices30 > 0) out.push({ ok: true, text: `${fa(s.identifiedPct)}٪ فروش‌ها با مشتری` });
  if (s.costMissing > 0) out.push({ ok: false, text: `${fa(s.costMissing)} کالای فعال قیمت خرید ندارد`, todo: 'قیمت خرید کالاها؛ بدون آن سود و تخفیف حساب نمی‌شود' });
  if (s.proposed === 0) out.push({ ok: null, text: 'هنوز پیشنهادی ساخته نشده (برای داده کم عادی است)' });
  else if (sparse) out.push({ok:null,text:`${fa(s.decided)} تصمیم از ${fa(s.proposed)} پیشنهاد؛ نتیجه را با موعد تصمیم مشتری مقایسه کنید.`});
  else if (s.decided < BAR.decisions) out.push({ ok: false, text: `${fa(s.proposed)} پیشنهاد، ${fa(s.decided)} تصمیم`, todo: 'بپرسید چرا پیشنهادها بی‌تصمیم مانده: نامفهوم؟ نامربوط؟ وقت نداشت؟' });
  else out.push({ ok: true, text: `${fa(s.decided)} تصمیم از ${fa(s.proposed)} پیشنهاد` });
  if (s.measured > 0) out.push({ ok: null, text: `برای ${fa(s.measured)} اقدام تحلیلی برآورد مالی ثبت شده است. مبلغ و مبنای هر برآورد در جزئیات همان اقدام آمده است.` });
  if (s.assessedCampaigns > 0) {
    out.push({ ok: s.positiveCampaigns > 0, text: `از ${fa(s.assessedCampaigns)} کمپین قابل ارزیابی با گروه کنترل، ${fa(s.positiveCampaigns)} کمپین شواهد سود افزایشی مثبت دارد.` });
  } else {
    out.push({ ok: null, text: 'برای سنجش سود افزایشی هنوز نتیجه قابل ارزیابی با گروه کنترل وجود ندارد.' });
  }
  if (s.daysSinceUse !== null && s.daysSinceUse > 7) out.push({ ok: false, text: `${fa(s.daysSinceUse)} روز است کسی از فروشگاه کاری در اپ نکرده`, todo: 'تماس با فروشنده' });
  return out;
}

const SQL = `
  WITH inv AS (
    SELECT seller_id, count(*) FILTER (WHERE purchased_at > now() - interval '30 days') AS n30,
           count(*) FILTER (WHERE purchased_at > now() - interval '30 days' AND customer_id IS NOT NULL) AS id30,
           max(purchased_at) AS last_sale
    FROM public.v_valid_invoices WHERE status='completed' GROUP BY seller_id),
  ins AS (
    SELECT seller_id, count(*) FILTER (WHERE status <> 'expired' OR decided_at IS NOT NULL) AS proposed,
           count(*) FILTER (WHERE decided_at IS NOT NULL OR (status = 'done' AND automation = 'auto')) AS decided,
           count(*) FILTER (WHERE status = 'done') AS done, count(measured_value) AS measured
    FROM public.insights GROUP BY seller_id),
  campaigns AS (
    SELECT seller_id, count(*) AS assessed, count(*) FILTER (WHERE outcome = 'positive') AS positive
    FROM public.action_outcome_logs
    WHERE action_type = 'campaign' AND outcome IN ('positive', 'not_positive')
      AND evidence #>> '{window,complete}' = 'true'
      AND jsonb_typeof(evidence -> 'delta_net_profit_95') = 'array'
      AND evidence ->> 'outcome_rule' IS NOT NULL
    GROUP BY seller_id),
  use AS (SELECT seller_id, max(created_at) AS last_use FROM public.audit_log WHERE actor_role IN ('owner', 'staff') GROUP BY seller_id)
  SELECT app.store_sales_model((now() at time zone app.business_tz())::date,s.id)->>'mode' as mode,
         leads.*,s.id,s.name, s.created_at, app.subscription_state(s.id) ->> 'state' AS sub,
         (SELECT count(*) FROM public.products p WHERE p.seller_id = s.id AND p.is_active) AS products,
         (SELECT count(*) FROM public.products p WHERE p.seller_id = s.id AND p.is_active AND p.cost_price <= 0) AS cost_missing,
         (SELECT count(*) FROM public.customers c WHERE c.seller_id = s.id AND c.erased_at IS NULL) AS customers,
         (SELECT count(*) FROM public.customers c WHERE c.seller_id = s.id AND c.consent_sms AND c.erased_at IS NULL) AS consenting,
         coalesce(inv.n30, 0) AS n30, coalesce(inv.id30, 0) AS id30, inv.last_sale,
         coalesce(ins.proposed, 0) AS proposed, coalesce(ins.decided, 0) AS decided, coalesce(ins.done, 0) AS done,
         coalesce(ins.measured, 0) AS measured, coalesce(campaigns.assessed, 0) AS assessed, coalesce(campaigns.positive, 0) AS positive, use.last_use
  FROM public.sellers s LEFT JOIN inv ON inv.seller_id = s.id LEFT JOIN ins ON ins.seller_id = s.id LEFT JOIN use ON use.seller_id = s.id
  LEFT JOIN campaigns ON campaigns.seller_id = s.id
  CROSS JOIN LATERAL (
    SELECT count(*) leads,count(q.followed_up_at) followed,
      count(distinct q.customer_id) filter(where exists(
        select 1 from public.v_valid_invoices v where v.seller_id=s.id and v.customer_id=q.customer_id
        and v.status='completed' and v.purchased_at>=q.created_at and v.purchased_at<=now())) converted,
      count(*) filter(where q.status='open' and q.outcome is distinct from 'bought' and h.stage<>'lost' and h.due<(now() at time zone app.business_tz())::date and (q.followed_up_at is null or h.due>(q.followed_up_at at time zone app.business_tz())::date) and not exists(select from public.acquisition_replies r where r.customer_id=q.customer_id and r.seller_id=s.id and r.created_at>=app.day_start(h.due))) overdue
    FROM public.inquiries q left join public.hub_contacts h on h.inquiry_id=q.id where q.seller_id=s.id and q.created_at>now()-interval '30 days' and q.created_at<=now()
  ) leads
  WHERE s.status = 'active' ORDER BY s.created_at`;

const SUB_FA = { unmanaged: 'بدون اشتراک', trial: 'دوره رایگان', active: 'فعال', grace: 'مهلت پرداخت', expired: 'متوقف' };
const days = (t) => (t ? Math.floor((Date.now() - new Date(t).getTime()) / 86_400_000) : null);

/** One store's numbers from a row of SQL (pure). */
export function storeFrom(r) {
  const n30 = Number(r.n30);
  return {
    mode:r.mode,leads:Number(r.leads),followed:Number(r.followed),converted:Number(r.converted),overdue:Number(r.overdue),
    name: r.name, weeks: Math.floor((days(r.created_at) ?? 0) / 7), sub: r.sub, products: Number(r.products), costMissing: Number(r.cost_missing),
    customers: Number(r.customers), consenting: Number(r.consenting), invoices30: n30, identifiedPct: n30 ? Math.round((100 * Number(r.id30)) / n30) : 0,
    daysSinceSale: days(r.last_sale), proposed: Number(r.proposed), decided: Number(r.decided), done: Number(r.done),
    measured: Number(r.measured), assessedCampaigns: Number(r.assessed), positiveCampaigns: Number(r.positive), daysSinceUse: days(r.last_use),
  };
}

export function markdown(stores, now = new Date()) {
  const lines = [`# گزارش آزمایشی فروشگاه‌ها`, '', `تاریخ: ${now.toLocaleDateString('fa-IR-u-ca-persian')} · ${fa(stores.length)} فروشگاه فعال`, ''];
  for (const s of stores) {
    lines.push(`## ${s.name}`, '', `${s.weeks < BAR.weeks ? `هفته ${fa(s.weeks + 1)} از ${fa(BAR.weeks)}` : `${fa(s.weeks)} هفته از شروع`} · اشتراک: ${SUB_FA[s.sub] ?? s.sub} · ${fa(s.products)} کالا · ${fa(s.customers)} مشتری (${fa(s.consenting)} با رضایت پیامک)`, '');
    for (const v of pilotVerdict(s)) lines.push(`- ${v.ok === true ? '✓' : v.ok === false ? '✗' : '…'} ${v.text}${v.todo ? ` ← ${v.todo}` : ''}`);
    lines.push("- ارزیابی اقتصادی جداگانه لازم است. در بخش سنجش اثر، سود پس از هزینه‌ها را برای کل دوره بررسی کنید. وجود یک کمپین موفق برای تأیید پایلوت کافی نیست.");
    lines.push('');
  }
  return lines.join('\n');
}

export async function readPilotStores(client) {
  return (await client.query(SQL)).rows.map(storeFrom);
}

async function main() {
  const { default: pg } = await import('pg');
  const outIdx = process.argv.indexOf('--out');
  const c = new pg.Client({ connectionString: databaseUrl() });
  await c.connect();
  try {
    await c.query('BEGIN READ ONLY');
    const stores = await readPilotStores(c);
    await c.query('COMMIT');
    const md = markdown(stores);
    console.log(md);
    if (outIdx > 0 && process.argv[outIdx + 1]) writeFileSync(process.argv[outIdx + 1], md);
  } finally { await c.end(); }
}

if (isMain(import.meta.url)) main().catch((e) => { console.error(`❌ pilot:report: ${e.message}`); process.exit(1); });
