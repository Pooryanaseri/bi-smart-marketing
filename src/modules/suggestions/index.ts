// Decision & Action Engine: smart suggestions — public contract (GR-02; PDF §14).
// Rules, expected value and risk are computed in SQL (generate_suggestions).
import type { PoolClient } from 'pg';

export type SuggestionStatus = 'draft' | 'pending_approval' | 'approved' | 'rejected' | 'scheduled' | 'executed' | 'expired' | 'cancelled';
export interface Suggestion {
  id: string; customerId: string | null; productId: string | null; customerCode: string | null; customerName: string | null;
  productName: string | null; engine: string; type: string; title: string; description: string; reasonCode: string;
  reason: Record<string, unknown>; confidence: number; expectedRevenue: number; expectedCost: number; expectedNetProfit: number;
  risk: 'low' | 'medium' | 'high'; channel: string; tone: string; incentive: string; ladderStep: number | null;
  status: SuggestionStatus; decisionNote: string | null; generatedAt: string; expiresAt: string;
}

/** Common eligibility for pending items. Callers retain their incentive, ranking and limit rules. */
export const pendingSuggestionFilter = "s.status = 'pending_approval' AND (s.expires_at IS NULL OR s.expires_at > now())";

const SQL = `
  SELECT s.*, cu.code AS customer_code, nullif(btrim(concat_ws(' ', cu.first_name, cu.last_name)), '') AS customer_name,
         pr.name AS product_name
  FROM public.smart_suggestions s
  LEFT JOIN public.customers cu ON cu.seller_id = s.seller_id AND cu.id = s.customer_id
  LEFT JOIN public.products pr ON pr.seller_id = s.seller_id AND pr.id = s.product_id`;

// eslint-disable-next-line @typescript-eslint/no-explicit-any
const map = (r: any): Suggestion => ({
  id: r.id, customerId: r.customer_id, productId: r.product_id, customerCode: r.customer_code, customerName: r.customer_name,
  productName: r.product_name, engine: r.engine, type: r.suggestion_type, title: r.title, description: r.description,
  reasonCode: r.reason_code, reason: r.reason_metadata_json, confidence: Number(r.confidence_score),
  expectedRevenue: Number(r.expected_revenue), expectedCost: Number(r.expected_cost), expectedNetProfit: Number(r.expected_net_profit),
  risk: r.risk_level, channel: r.recommended_channel, tone: r.recommended_tone, incentive: r.recommended_incentive,
  ladderStep: r.ladder_step, status: r.status, decisionNote: r.decision_note,
  generatedAt: new Date(r.generated_at).toISOString(), expiresAt: new Date(r.expires_at).toISOString(),
});

/** Open suggestions (awaiting a decision or ready), most valuable first. */
export async function getOpenSuggestions(db: PoolClient, limit = 30): Promise<Suggestion[]> {
  const { rows } = await db.query(`${SQL}
    WHERE s.status IN ('pending_approval', 'approved', 'scheduled') AND s.expires_at > now()
    ORDER BY (s.status = 'pending_approval') DESC, s.expected_net_profit DESC, s.generated_at DESC LIMIT $1`, [limit]);
  return rows.map(map);
}

export async function getPendingSuggestionDetails(db: PoolClient, ids: string[]): Promise<Suggestion[]> {
  if (!ids.length) return [];
  const { rows } = await db.query(`${SQL} WHERE ${pendingSuggestionFilter} AND s.id=ANY($1::uuid[]) ORDER BY s.id`, [ids]);
  return rows.map(map);
}

export async function getCustomerSuggestions(db: PoolClient, customerId: string): Promise<Suggestion[]> {
  const { rows } = await db.query(`${SQL} WHERE s.customer_id = $1 ORDER BY s.generated_at DESC LIMIT 20`, [customerId]);
  return rows.map(map);
}

/** Counts of the latest run, including explicit "no action" decisions. */
export async function getSuggestionSummary(db: PoolClient): Promise<{ type: string; status: string; n: number }[]> {
  const { rows } = await db.query(`SELECT suggestion_type AS type, status, count(*)::int AS n FROM public.smart_suggestions
    WHERE generated_at > now() - interval '7 days' GROUP BY 1, 2 ORDER BY 1, 2`);
  return rows;
}

export async function decideSuggestion(db: PoolClient, id: string, approve: boolean, note: string | null) {
  const { rows } = await db.query('SELECT public.decide_suggestion($1, $2, $3) AS r', [id, approve, note]);
  return rows[0].r as { decided: boolean; status?: string; reason?: string };
}

export const TYPE_LABEL: Record<string, string> = {
  winback: 'بازگشت', reactivation: 'فعال‌سازی دوباره', vip_care: 'خدمت مشتری ویژه', welcome: 'خوشامد', cross_sell: 'فروش مکمل',
  dead_stock_clearance: 'کالای راکد', restock_alert: 'تأمین موجودی', no_action: 'بدون اقدام',
  loyalty_upgrade: 'ارتقای باشگاه', referral_invite: 'دعوت به معرفی', second_purchase: 'یادآوری خرید دوم', replenishment: 'خرید دوباره', abandoned_cart: 'سبد نیمه‌کاره', back_in_stock: 'موجود شد', inquiry_followup: 'پیگیری استعلام', inquiry_offer: 'تخفیف استعلام', birthday: 'تبریک تولد',
};
export const RISK_META: Record<Suggestion['risk'], { label: string; tone: string }> = {
  low: { label: 'ریسک کم', tone: 'success' }, medium: { label: 'ریسک متوسط', tone: 'warning' }, high: { label: 'ریسک بالا', tone: 'danger' },
};
export const TONE_LABEL: Record<string, string> = {
  exclusive: 'انحصاری و محترمانه', encouraging: 'ترغیب‌کننده', empathetic: 'همدلانه', welcoming: 'خوش‌آمدگویانه', transparent: 'شفاف', neutral: '—',
};
export const INCENTIVE_LABEL: Record<string, string> = {
  none: 'بدون مشوق', gift: 'هدیه', free_shipping: 'ارسال رایگان', wallet_credit: 'اعتبار خرید', discount: 'تخفیف',
};
export const LADDER = ['پیام خدماتی', 'درخواست بازخورد', 'اعتبار خرید', 'تخفیف هدفمند', 'توقف پیام‌رسانی'];
export const STATUS_LABEL: Record<SuggestionStatus, string> = {
  draft: 'پیش‌نویس', pending_approval: 'منتظر تأیید مالک', approved: 'تأییدشده', rejected: 'ردشده', scheduled: 'زمان‌بندی‌شده',
  executed: 'اجراشده', expired: 'منقضی', cancelled: 'بدون اقدام',
};

export interface JourneyStep {
  sent: number; held_out: number;
  treatment: { measured: number; bought: number; rate: number | null }; control: { measured: number; bought: number; rate: number | null };
  uplift_pp: number | null;
}
export interface Journey {
  gap: { days: number; source: 'median' | 'default'; second_purchases: number; median_days: number | null; repeat_rate_180d: number | null; repeat_cohort: number };
  steps: Partial<Record<'welcome' | 'second_purchase', JourneyStep>>;
}

/** The first -> second purchase journey (migration 0083): the store's typical gap and what each step did. */
export async function getJourney(db: PoolClient, asOf: string): Promise<Journey> {
  const { rows } = await db.query('SELECT public.second_purchase_journey($1::date) AS j', [asOf]);
  return rows[0].j;
}

/** 7-day outcomes of executed suggestions in the last 30 days (PDF §15), treatment vs held-out control. */
export async function getOutcomeSummary(db: PoolClient) {
  const { rows } = await db.query(`
    SELECT count(*) FILTER (WHERE outcome IN ('positive', 'not_positive'))::int AS treated,
           count(*) FILTER (WHERE outcome = 'positive')::int AS treated_buyers,
           count(*) FILTER (WHERE outcome = 'held_out')::int AS control,
           count(*) FILTER (WHERE outcome = 'held_out' AND actual_purchase)::int AS control_buyers,
           coalesce(sum(actual_net_profit) FILTER (WHERE outcome IN ('positive', 'not_positive')), 0) AS treated_net_profit
      FROM public.action_outcome_logs
     WHERE action_type = 'suggestion' AND measured_at > now() - interval '30 days'`);
  const r = rows[0];
  return { treated: r.treated, treatedBuyers: r.treated_buyers, control: r.control, controlBuyers: r.control_buyers,
           treatedNetProfit: Number(r.treated_net_profit) };
}

/** Why a suggestion exists or was held back, in plain Persian (reason_code from generate_suggestions). */
export const REASON_CODE_FA: Record<string, string> = {
  segment_at_risk: 'مشتری در حال رفتن است', segment_churned: 'مشتری مدتی است خرید نکرده (رفته)', segment_vip: 'مشتری ویژه است',
  segment_new: 'مشتری تازه است', affinity_rule: 'کالایی که معمولاً با خرید قبلی او خریده می‌شود', dead_stock_rule: 'کالای راکد',
  restock_rule: 'نیاز به سفارش دوباره کالا', escalation_exhausted: 'پله‌های پیگیری تمام شده؛ دیگر پیگیری نمی‌شود',
  price_sensitivity_low: 'این مشتری به قیمت حساس نیست؛ پول خرج نمی‌شود', price_sensitivity_medium: 'حساسیت قیمتی متوسط؛ تخفیف داده نمی‌شود',
  expected_net_profit_not_positive: 'سود اضافه مورد انتظار مثبت نیست', category_unresponsive_to_discount: 'دسته اصلی این مشتری با تخفیف بیشتر فروش نمی‌رود',
  unprofitable_customer: 'این مشتری با هزینه‌های خدمت‌رسانی زیان‌ده است؛ مشوق پولی نمی‌گیرد',
  journey_second_purchase: 'خریدار اول، از فاصله معمول خرید دوم گذشته و هنوز خرید دوم نکرده',
  replenishment_cycle: 'یک دوره خرید دوباره از آخرین خرید این کالا گذشته',
  abandoned_checkout: 'سفارشی شروع شد و پرداخت نشد؛ همه اقلام موجود است',
  inquiry_back_in_stock: 'سراغ کالایی را گرفت که ناموجود بود و اکنون موجود است',
  inquiry_open: 'درباره کالایی پرسید و هنوز تصمیم نگرفته است',
  inquiry_offer: 'چند روز پس از استعلام هنوز نخریده؛ تخفیف تعیین‌شده توسط مالک با سود اضافه مثبت',
  discount_not_profitable: 'تخفیف تعیین‌شده سود اضافه ندارد؛ فرستاده نمی‌شود',
};
