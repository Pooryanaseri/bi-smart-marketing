import type { PoolClient } from 'pg';
import { getCustomerOverview } from '@/modules/customer-intelligence';
import { getInventoryIntelligence, summarizeInventory } from '@/modules/inventory';
import { getReport as getInquiryReport } from '@/modules/inquiries';
import { getPartyBalances } from '@/modules/accounting';

/**
 * «پول خوابیده»: money the store's own data says is lying on the table today, each with the one step that
 * brings it back, and what the steps the owner approved actually brought back (against their control groups).
 * Every figure comes from an analysis the app already runs; nothing here is estimated anew.
 */
export interface MoneyItem {
  key: 'leaving' | 'dead_stock' | 'inquiries' | 'receivables' | 'carts';
  title: string;
  amount: number;
  why: string;
  cta: { label: string; href?: string; action?: 'winback' };
}
export interface MoneyOnTable { items: MoneyItem[]; total: number; returned: { amount: number; measured: number; campaigns: number } }

const n = (v: unknown) => (v == null ? 0 : Number(v) || 0);

export async function getMoneyOnTable(db: PoolClient, asOf: string, owner: boolean): Promise<MoneyOnTable> {
  const items: MoneyItem[] = [];

  // customers drifting away: what they bought in a year (the segments' own totals)
  const rfm = await getCustomerOverview(db, asOf, null, false);
  const seg = (k: string) => rfm.segments.find((s) => s.segment === k);
  const atRisk = seg('At Risk'), churned = seg('Churned');
  const leavingValue = n(atRisk?.monetary) + n(churned?.monetary);
  const leavingPeople = n(atRisk?.customers) + n(churned?.customers);
  if (leavingValue > 0 && !['rare','project','once'].includes((await db.query("select app.growth_model($1::date)->>'mode' mode",[asOf])).rows[0].mode)) items.push({ key: 'leaving', title: `${leavingPeople.toLocaleString('fa-IR')} مشتری که دارند می‌روند`, amount: leavingValue,
    why: 'این‌قدر در سال گذشته از شما خریدند و حالا دیرتر از عادتشان برگشته‌اند یا دیگر نیامده‌اند.',
    cta: { label: 'برگردانش (پیام بازگشت، با تأیید شما)', action: 'winback' } });

  // stock that does not sell: its cost is money on the shelf
  const inv = summarizeInventory((await getInventoryIntelligence(db, asOf)).rows);
  if (n(inv.deadStockValue) > 0) items.push({ key: 'dead_stock', title: `${inv.deadStock.toLocaleString('fa-IR')} کالای راکد`, amount: n(inv.deadStockValue),
    why: 'قیمت خرید کالاهایی که مدت‌هاست فروش نرفته؛ پولی که روی قفسه خوابیده است.',
    cta: { label: 'برنامه تخفیف پله‌ای سودآور', href: '/pricing' } });

  // asked but did not buy (90 days): each unanswered ask at today's price
  const inq = await getInquiryReport(db, asOf, 90);
  const lost = inq.products.reduce((a, p) => a + Math.max(0, n(p.asked) - n(p.converted)) * n(p.price_now ?? p.avg_quoted), 0);
  if (lost > 0 && inq.open > 0) items.push({ key: 'inquiries', title: `${n(inq.open).toLocaleString('fa-IR')} استعلام بی‌نتیجه`, amount: lost,
    why: 'کسانی که پرسیدند و نخریدند، به قیمت امروز همان کالاها (۹۰ روز اخیر).',
    cta: { label: 'پیگیری استعلام‌ها', href: '/inquiries' } });

  // unpaid credit sales (owner only: the books are the owner's)
  if (owner) {
    const owed = (await getPartyBalances(db)).filter((p) => p.party === 'customer' && n(p.balance) > 0);
    const owedSum = owed.reduce((a, p) => a + n(p.balance), 0);
    if (owedSum > 0) items.push({ key: 'receivables', title: `${owed.length.toLocaleString('fa-IR')} مشتری بدهکار`, amount: owedSum,
      why: 'فروش نسیه‌ای که هنوز پولش نرسیده است.', cta: { label: 'دیدن طلب‌ها', href: '/accounting?tab=reports' } });
  }

  // checkouts started on the website and not paid (30 days)
  const carts = (await db.query('SELECT public.abandoned_checkout_report($1::date, 30) AS r', [asOf])).rows[0]?.r;
  if (carts && n(carts.open) > 0 && n(carts.checkouts) > 0) {
    const openValue = n(carts.value) * (n(carts.open) / n(carts.checkouts));
    if (openValue > 0) items.push({ key: 'carts', title: `${n(carts.open).toLocaleString('fa-IR')} سبد نیمه‌کاره سایت`, amount: Math.round(openValue),
      why: 'سفارش‌هایی که شروع شد و پرداخت نشد (۳۰ روز اخیر).', cta: { label: 'یادآوری سبدها', href: '/carts' } });
  }

  // what came back: the incremental net profit the approved actions measured against their control groups (90 days)
  const sb = (await db.query('SELECT coalesce(sum(incremental_net_profit) FILTER (WHERE measured > 0), 0) AS p, coalesce(sum(measured), 0)::int AS m, coalesce(sum(campaigns), 0)::int AS c FROM public.action_scoreboard(90)')).rows[0];
  items.sort((a, b) => b.amount - a.amount);
  return { items, total: items.reduce((a, i) => a + i.amount, 0), returned: { amount: n(sb.p), measured: n(sb.m), campaigns: n(sb.c) } };
}

/**
 * One tap on «برگردانش» for the leaving customers: an ordinary win-back campaign to the «در حال رفتن» group,
 * no discount, a 20% control group, sent only after the owner approves it in «امروز» (the campaign gates apply).
 * The same campaign still waiting is returned instead of a second one.
 */
export async function prepareWinback(db: PoolClient, storeName: string): Promise<{ campaignId: string; duplicate: boolean }> {
  const waiting = (await db.query(`SELECT id FROM public.campaigns WHERE status IN ('draft', 'pending_approval', 'approved')
    AND inclusion_rules ->> 'source' = 'money_finder' ORDER BY created_at DESC LIMIT 1`)).rows[0];
  if (waiting) return { campaignId: waiting.id, duplicate: true };
  const message = `سلام، مدتی است به ${storeName} سر نزده‌اید و جایتان خالی است. کالاهای تازه رسیده؛ خوشحال می‌شویم دوباره ببینیمتان.`;
  const { rows: [c] } = await db.query(
    `INSERT INTO public.campaigns (name, objective, audience, inclusion_rules, exclusion_rules, message, tone, channel, incentive_type,
       control_group_pct, attribution_window_days, success_kpi)
     VALUES ('بازگرداندن مشتریانی که دارند می‌روند', 'winback', '{"segments": ["At Risk"]}'::jsonb, '{"source": "money_finder"}'::jsonb,
       '{"recently_messaged_days": 14}'::jsonb, $1, 'friendly', 'sms', 'none', 20, 14, 'net_profit') RETURNING id`, [message]);
  // the gates run as for any campaign; 'owner_review' (0129) keeps it waiting for the owner in «امروز»
  await db.query('SELECT public.submit_campaign($1)', [c.id]);
  return { campaignId: c.id, duplicate: false };
}
