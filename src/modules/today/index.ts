import { pendingSuggestionFilter } from '@/modules/suggestions';
import type { PoolClient } from 'pg';
import { faDec, faInt } from '@/lib/format';
import { TRIGGER_LABEL } from '@/modules/action-engine';
import { explain, getOpenInsights } from '@/modules/insights';
import { calibrationText, listCalibrations } from '@/modules/settings';

/**
 * "Today": every decision waiting for the owner and every alert, in one list (GR-07 approvals in one place).
 * Decisions first, by expected incremental net profit; then alerts. Each item carries its evidence (GR-09).
 */
export type InboxKind = 'campaign' | 'suggestion' | 'bundle' | 'correction' | 'calibration' | 'referral' | 'insight' | 'alert';
export interface InboxItem {
  kind: InboxKind;
  id: string;
  title: string;
  /** one plain sentence: what happens if the owner says yes (the card shows it; the numbers stay in `detail`) */
  summary?: string;
  detail: string;
  expectedProfit: number | null;
  link: string;
  customerId?: string;
  decidable: boolean;
}

const n = (v: unknown) => (v == null ? null : Number(v));

export async function getInbox(db: PoolClient, asOf: string, part: 'all' | 'decisions' | 'alerts' = 'all'): Promise<InboxItem[]> {
  const items: InboxItem[] = [];
  // the home page asks for the decisions first and streams the alerts after (a short wait for the top of the page)
  if (part !== 'alerts') {
  const camps = (await db.query(`SELECT id, name, risk FROM public.campaigns WHERE status = 'pending_approval' ORDER BY submitted_at`)).rows;
  for (const c of camps) {
    // a VIP offer (0125) is judged on the whole offer, the VIPs who get it without a message included
    const est = c.risk?.vip_offer ?? c.risk?.incentive_estimate, power = c.risk?.power, vip = c.risk?.vip_offer;
    const treated = n(c.risk?.audience?.treatment) ?? 0;
    items.push({
      kind: 'campaign', id: c.id, title: `کمپین «${c.name}» منتظر تأیید است`, link: '/report#campaigns-h', decidable: true,
      expectedProfit: n(est?.expected_delta_net_profit),
      summary: (vip
        ? `با تأیید، ${faInt(n(vip.messaged_customers))} مشتری ویژه پیامک می‌گیرند و همه ${faInt((n(vip.messaged_customers) ?? 0) + (n(vip.unmessaged_customers) ?? 0))} مشتری ویژه سر صندوق ${faInt(n(vip.discount_pct))}٪ تخفیف می‌گیرند.`
        : `با تأیید، به ${faInt(treated)} مشتری پیام فرستاده می‌شود؛ چند مشتری عمداً پیام نمی‌گیرند تا اثر واقعی پیام سنجیده شود.`)
        + (power?.verdict === 'underpowered' ? ' مشتریان کم‌اند، پس نتیجه سنجش قطعی نخواهد بود.' : ''),
      detail: [
        `آزمون ${faInt(c.risk?.audience?.treatment ?? null)} / کنترل ${faInt(c.risk?.audience?.control ?? null)} مشتری`,
        vip ? `تخفیف ${faInt(n(vip.discount_pct))}٪ برای ${faInt(n(vip.messaged_customers))} مشتری ویژه با پیامک و ${faInt(n(vip.unmessaged_customers))} مشتری ویژه بدون پیامک (سر صندوق)` : null,
        (c.risk?.approval_triggers ?? []).length ? `دلیل تأیید انسانی: ${(c.risk.approval_triggers as string[]).map((t) => TRIGGER_LABEL[t] ?? t).join('، ')}` : null,
        power?.verdict === 'underpowered' ? `حجم نمونه کم است (کوچک‌ترین اثر قابل‌دیدن ${faDec(power.mde_pp)} واحد درصد)` : null,
      ].filter(Boolean).join(' · '),
    });
  }
  const sugg = (await db.query(`SELECT s.id, s.customer_id, s.title, s.description, s.expected_net_profit, s.recommended_incentive,
      coalesce(nullif(btrim(concat_ws(' ', cu.first_name, cu.last_name)), ''), cu.code) AS customer
    FROM public.smart_suggestions s LEFT JOIN public.customers cu ON cu.seller_id = s.seller_id AND cu.id = s.customer_id
    WHERE ${pendingSuggestionFilter} AND (s.suggestion_type not in ('winback','reactivation','second_purchase') or (select app.growth_model((now() at time zone app.business_tz())::date)->>'mode') not in ('once','project','rare')) ORDER BY s.expected_net_profit DESC NULLS LAST LIMIT 50`)).rows;
  for (const s of sugg) {
    items.push({ kind: 'suggestion', id: s.id, customerId: s.customer_id, title: `${s.title}${s.customer ? ` · ${s.customer}` : ''}`,
      summary: s.customer ? `با تأیید، این پیام برای ${s.customer} فرستاده می‌شود.` : 'با تأیید، این پیشنهاد اجرا می‌شود.',
      detail: s.description, expectedProfit: n(s.expected_net_profit), link: s.customer_id ? `/customers/${s.customer_id}` : '/report#sugg-h', decidable: true });
  }
  const bundles = (await db.query(`SELECT b.id, pa.name AS a, pb.name AS b, b.discount_pct, b.evidence FROM public.bundle_offers b
    JOIN public.products pa ON pa.id = b.antecedent_product_id JOIN public.products pb ON pb.id = b.consequent_product_id
    WHERE b.status = 'proposed' ORDER BY b.created_at`)).rows;
  for (const b of bundles) {
    items.push({ kind: 'bundle', id: b.id, title: `بسته «${b.a} + ${b.b}» با ${faDec(b.discount_pct)}٪ تخفیف`, link: '/basket#offers-h', decidable: true,
      summary: `با تأیید، کسی که «${b.a}» می‌خرد «${b.b}» را با ${faDec(b.discount_pct)}٪ تخفیف کنارش می‌گیرد.`,
      detail: 'پیشنهاد بسته؛ سود در سقف افزایش اثبات‌نشده بررسی شده است', expectedProfit: n(b.evidence?.delta_net_profit_per_a_order_at_cap) });
  }
  const corr = (await db.query(`SELECT id, kind, stratum, current_value, proposed_value FROM public.uplift_corrections WHERE status = 'proposed' ORDER BY created_at`)).rows;
  for (const k of corr) {
    items.push({ kind: 'correction', id: k.id, link: '/uplift#corr-h', decidable: true, expectedProfit: null,
      title: k.kind === 'uplift_cap' ? 'اصلاح خودکار: پایین آوردن سقف اثر فرضی' : 'اصلاح خودکار: توقف یک هدف برای یک گروه',
      summary: k.kind === 'uplift_cap'
        ? 'پیام‌ها کمتر از فرض اثر داشته‌اند؛ با تأیید، برآورد سود محتاط‌تر می‌شود تا تخفیف بی‌سود داده نشود.'
        : 'این نوع کمپین برای این گروه مشتری سود نداده؛ با تأیید، دیگر برایشان ساخته نمی‌شود.',
      detail: k.kind === 'uplift_cap' ? `از ${faDec(k.current_value)} به ${faDec(k.proposed_value)} واحد درصد` : `${k.stratum?.objective ?? ''} × ${k.stratum?.segment ?? ''}` });
  }
  for (const p of (await listCalibrations(db)).filter((x) => x.status === 'pending')) {
    const t = calibrationText(p);
    items.push({ kind: 'calibration', id: p.id, link: '/settings#calib-h', decidable: true, expectedProfit: null,
      title: `تنظیم از روی داده: ${t.title}`, detail: `${t.change} · ${t.evidence}`,
      summary: p.kind === 'recency'
        ? 'با تأیید، مرز «فعال»، «در خطر» و «رفته» با عادت خرید مشتریان خودتان جور می‌شود. پیامی فرستاده نمی‌شود.'
        : 'با تأیید، «کالای راکد» با سرعت فروش کالاهای خودتان تعیین می‌شود. قیمتی عوض نمی‌شود.' });
  }
  const refs = (await db.query(`SELECT r.id, r.referee_id, r.fraud_score, r.fraud_reasons FROM public.referral_logs r WHERE r.status = 'review' ORDER BY r.created_at`)).rows;
  for (const r of refs) {
    items.push({ kind: 'referral', id: r.id, customerId: r.referee_id, link: `/customers/${r.referee_id}`, decidable: true, expectedProfit: null,
      title: 'معرفی دوست نیاز به بررسی دارد', detail: `امتیاز تقلب ${faDec(r.fraud_score)}`,
      summary: 'این معرفی نشانه‌های تقلب دارد؛ با تأیید، پاداش معرفی داده می‌شود.' });
  }

  // the insight cycle (0112): findings of the nightly analyses that wait for the owner
  for (const i of (await getOpenInsights(db)).filter((x) => x.automation === 'approval')) {
    const e = explain(i);
    items.push({ kind: 'insight', id: i.id, link: '/insights', decidable: true, expectedProfit: i.value_basis === 'per_month' ? i.expected_value : null,
      customerId: i.subject_type === 'customer' ? i.subject_id ?? undefined : undefined,
      title: e.title, detail: `${e.analysis} اقدام: ${e.action} · ارزش: ${e.value}`,
      summary: `با تأیید: ${e.action}. ${e.analysis}` });
  }

  }
  if (part !== 'decisions') {
  // alerts (no decision here; a link to where it is handled)
  const regate = (await db.query(`SELECT count(*)::int AS n FROM public.campaigns WHERE status = 'approved' AND decision_note = 'regate_non_incremental_profit'`)).rows[0].n;
  if (regate) items.push({ kind: 'alert', id: 'regate', title: `${faInt(regate)} کمپین تأییدشده ارسال نشد`, link: '/report#campaigns-h', decidable: false, expectedProfit: null,
    detail: 'با داده‌های امروز سود اضافه مورد انتظار مشوق مثبت نیست؛ بررسی یا لغو کنید.' });
  const short = (await db.query(`SELECT count(*) FILTER (WHERE signal = 'expected_shortfall')::int AS n FROM public.forecast_restock_signals($1::date)`, [asOf])).rows[0].n;
  if (short) items.push({ kind: 'alert', id: 'restock', title: `${faInt(short)} کالا در ۴ هفته آینده کم می‌آید`, link: '/forecast', decidable: false, expectedProfit: null,
    detail: 'تقاضای پیش‌بینی‌شده از موجودی بیشتر است؛ سفارش خرید را بررسی کنید.' });
  const comp = (await db.query(`SELECT count(*) FILTER (WHERE alert <> 'none')::int AS n FROM public.competitor_alerts($1::date)`, [asOf])).rows[0].n;
  if (comp) items.push({ kind: 'alert', id: 'competitors', title: `${faInt(comp)} هشدار قیمت رقبا`, link: '/competitors', decidable: false, expectedProfit: null,
    detail: 'تغییر یا فاصله قیمت رقیب؛ قیمت شما هرگز خودکار تغییر نمی‌کند.' });
  const drift = (await db.query(`SELECT count(DISTINCT model_key)::int AS n FROM public.ml_runs r
    WHERE run_type = 'score' AND drift_flag AND created_at = (SELECT max(created_at) FROM public.ml_runs x WHERE x.model_key = r.model_key AND x.run_type = 'score')`)).rows[0].n;
  if (drift) items.push({ kind: 'alert', id: 'drift', title: `رانش در ${faInt(drift)} مدل`, link: '/models', decidable: false, expectedProfit: null,
    detail: 'جمعیت امروز با جمعیتی که مدل روی آن سنجیده شد فرق دارد؛ آموزش دوباره لازم است.' });
  const budget = (await db.query('SELECT public.marketing_budget_status(now()) AS r')).rows[0]?.r;
  if (budget?.budget != null && Number(budget.remaining) <= 0) items.push({ kind: 'alert', id: 'budget', title: 'بودجه ماهانه بازاریابی تمام شده است',
    link: '/settings#budget-h', decidable: false, expectedProfit: null, detail: 'پیشنهادهای تأییدشده تا ماه بعد یا افزایش بودجه منتظر می‌مانند.' });
  // a kind of action that measured as losing money and is still on (0107)
  const losing = (await db.query("SELECT kind FROM public.action_scoreboard(365) WHERE verdict = 'loses' AND enabled AND kind NOT LIKE 'manual\\_%'")).rows;
  if (losing.length) items.push({ kind: 'alert', id: 'scoreboard', link: '/uplift#score-h', decidable: false, expectedProfit: null,
    title: `${faInt(losing.length)} نوع اقدام با گروه مقایسه سود نداده و هنوز روشن است`,
    detail: 'در کارنامه سود ببینید و اگر دلیلش را می‌دانید خاموشش کنید.' });
  // unhappy customers in the last 7 days (0100): a call before they leave
  const low = (await db.query(`SELECT f.customer_id, f.score, f.comment,
      coalesce(nullif(btrim(concat_ws(' ', cu.first_name, cu.last_name)), ''), cu.code) AS customer
    FROM public.feedback_requests f JOIN public.customers cu ON cu.seller_id = f.seller_id AND cu.id = f.customer_id
    WHERE f.score <= 2 AND f.answered_at >= now() - interval '7 days' ORDER BY f.answered_at DESC`)).rows;
  for (const l of low) items.push({ kind: 'alert', id: `feedback-${l.customer_id}`, link: `/customers/${l.customer_id}`, decidable: false, expectedProfit: null,
    customerId: l.customer_id, title: `${l.customer} از خریدش ناراضی بود (${faInt(l.score)} از ۵)`,
    detail: l.comment ? `«${l.comment}» · پیش از اینکه برود، به او پیام بدهید.` : 'توضیحی ننوشته است؛ پیش از اینکه برود، به او پیام بدهید.' });
  // selling below what the next purchase costs (0098)
  const below = (await db.query('SELECT count(*) FILTER (WHERE below_cost)::int AS n FROM public.lagging_prices()')).rows[0].n;
  if (below) items.push({ kind: 'alert', id: 'below-cost', link: '/pricing#lag-h', decidable: false, expectedProfit: null,
    title: `${faInt(below)} کالا ارزان‌تر از قیمت خرید امروزش فروخته می‌شود`,
    detail: 'قیمت خرید تازه از قیمت فروش بالاتر است؛ قیمت فروش را بازبینی کنید (هیچ قیمتی خودکار عوض نمی‌شود).' });
  // most sales without a customer: the store's marketing reaches few of its buyers (0096)
  const idr = (await db.query('SELECT public.identified_customer_rate($1::date) AS r', [asOf])).rows[0].r?.recent;
  if (idr && idr.invoices >= 30 && Number(idr.rate) < 0.6) items.push({ kind: 'alert', id: 'identified', link: '/kpi#k-ident', decidable: false, expectedProfit: null,
    title: `فقط ${faInt(Math.round(Number(idr.rate) * 100))}٪ فاکتورها مشتری مشخص دارند`,
    detail: `${faInt(idr.invoices - idr.identified)} فاکتور ۹۰ روز اخیر بی‌نام است و این خریداران در هیچ کمپین یا یادآوری نیستند؛ هنگام فروش شماره همراه را بپرسید.` });

  }
  const rank = (i: InboxItem) => (i.kind === 'alert' ? 1 : 0);
  return items.sort((a, b) => rank(a) - rank(b) || (b.expectedProfit ?? -Infinity) - (a.expectedProfit ?? -Infinity));
}
