// Action Engine & campaigns — public contract of the module (GR-02).
// Workflow, guardrails and measurement live in SQL (submit/decide/dispatch/measure_campaign).
import type { PoolClient } from 'pg';

export type CampaignStatus =
  | 'draft' | 'pending_approval' | 'approved' | 'rejected' | 'running' | 'completed' | 'measured' | 'cancelled';
export type Outcome = 'positive' | 'not_positive' | 'insufficient_sample' | 'pending';

interface GroupResult {
  customers: number;
  converters: number;
  conversion_rate: number | null;
  net_profit: number;
  revenue: number;
  mean_net_profit: number | null;
}

export interface CampaignPower {
  treatment: number; control: number; organic_rate: number; window_days: number;
  mde_pp: number | null; planning_uplift_pp: number; planning_uplift_source: 'measured_point_estimate' | 'assumed';
  needed_audience: number | null; verdict: 'adequate' | 'underpowered' | 'no_expected_effect' | 'no_experiment';
}

export interface MeasurementEvidence {
  window: { from: string; to: string; days: number; complete: boolean };
  treatment: GroupResult;
  control: GroupResult;
  incremental_net_profit: number;
  message_cost: number;
  /** credit actually spent from a wallet campaign (migration 0024); absent on older measurements */
  wallet_cost?: number;
  delta_net_profit: number;
  uplift_pct: number | null;
  conversion_z_score: number | null;
  significant_95: boolean;
  /** 95% interval of ΔNetProfit (migration 0040; absent in older measurements). */
  delta_net_profit_95?: [number, number] | null;
  min_group_size: number;
  /** A/B of the wording (migration 0082), when the campaign has a second text */
  variants?: {
    a: VariantResult; b: VariantResult;
    conversion_z_b_minus_a: number | null; mean_net_profit_b_minus_a: number | null;
    mean_net_profit_b_minus_a_95: [number, number] | null;
    winner: 'a' | 'b' | 'no_difference' | 'pending' | 'insufficient_sample';
  };
}

export interface VariantResult { text: string; customers: number; converters: number; conversion_rate: number | null; mean_net_profit: number }

export interface IncentiveEstimate {
  treated_customers: number;
  avg_organic_purchase_probability: number;
  expected_uplift_pp: number;
  discount_pct?: number;
  /** wallet-credit campaigns (migration 0024) */
  wallet_credit?: number;
  valid_days?: number;
  expected_credit_spent?: number;
  avg_order_value: number;
  avg_margin: number;
  expected_profit_with_offer: number;
  expected_profit_without_offer: number;
  message_cost: number;
  expected_delta_net_profit: number;
  /** Where the uplift came from (migration 0016, review M-04). Absent on older estimates. */
  uplift?: UpliftEvidence;
}

export interface UpliftEvidence {
  source: 'measured' | 'asserted_unproven';
  asserted_uplift_pp: number;
  used_uplift_pp: number;
  cap_pp?: number;
  measured_campaigns: number;
  measured_uplift_pp?: number;
  lower95_uplift_pp?: number;
  treatment?: { customers: number; converters: number; conversion_rate: number };
  control?: { customers: number; converters: number; conversion_rate: number };
}

export interface Campaign {
  id: string;
  name: string;
  objective: string;
  status: CampaignStatus;
  channel: string;
  message: string;
  incentiveType: string;
  discountPct: number;
  walletAmount: number | null;
  walletValidDays: number | null;
  controlGroupPct: number;
  attributionWindowDays: number;
  segments: string[];
  decisionNote: string | null;
  requiresApproval: boolean | null;
  risk: {
    risk_score?: number;
    approval_triggers?: string[];
    audience?: { treatment: number; control: number; excluded: number };
    thresholds?: { min_group_size?: number };
    measurable?: boolean;
    incentive_estimate?: IncentiveEstimate | null;
    /** Statistical power of the experiment (migration 0042). */
    power?: CampaignPower | null;
    /** Re-estimate at dispatch (migration 0044). */
    regate?: IncentiveEstimate | null;
  } | null;
  startsAt: string | null;
  approvedAt: string | null;
  logs: { queued: number; sent: number; delivered: number; failed: number; suppressed: number; clicked: number };
  outcome: Outcome | null;
  measurement: MeasurementEvidence | null;
}

export async function getCampaigns(db: PoolClient): Promise<Campaign[]> {
  const { rows } = await db.query(`
    SELECT c.*, o.outcome, o.evidence AS outcome_evidence,
           f.queued, f.sent, f.delivered, f.failed, f.suppressed, f.clicked
    FROM public.campaigns c
    LEFT JOIN public.action_outcome_logs o ON o.action_type = 'campaign' AND o.action_id = c.id
    CROSS JOIN LATERAL (
      SELECT count(*) FILTER (WHERE l.status IN ('queued', 'sending'))::int AS queued,
             count(*) FILTER (WHERE l.status = 'sent')::int AS sent,
             count(*) FILTER (WHERE l.status IN ('delivered', 'opened', 'clicked', 'converted'))::int AS delivered,
             count(*) FILTER (WHERE l.status = 'failed')::int AS failed,
             count(*) FILTER (WHERE l.status = 'suppressed')::int AS suppressed,
             count(*) FILTER (WHERE l.clicked_at IS NOT NULL)::int AS clicked
      FROM public.campaign_logs l WHERE l.campaign_id = c.id
    ) f
    ORDER BY CASE c.status WHEN 'pending_approval' THEN 0 WHEN 'running' THEN 1 WHEN 'measured' THEN 2 ELSE 3 END, c.created_at`);
  return rows.map((r) => ({
    id: r.id,
    name: r.name,
    objective: r.objective,
    status: r.status,
    channel: r.channel,
    message: r.message,
    incentiveType: r.incentive_type,
    discountPct: Number(r.incentive_discount_pct),
    walletAmount: r.incentive_wallet_amount === null ? null : Number(r.incentive_wallet_amount),
    walletValidDays: r.incentive_valid_days,
    controlGroupPct: r.control_group_pct,
    attributionWindowDays: r.attribution_window_days,
    segments: r.audience?.segments ?? [],
    decisionNote: r.decision_note,
    requiresApproval: r.requires_approval,
    risk: r.risk,
    startsAt: r.starts_at ? new Date(r.starts_at).toISOString() : null,
    approvedAt: r.approved_at ? new Date(r.approved_at).toISOString() : null,
    logs: { queued: r.queued, sent: r.sent, delivered: r.delivered, failed: r.failed, suppressed: r.suppressed, clicked: r.clicked },
    outcome: r.outcome,
    measurement: r.outcome_evidence,
  }));
}

/** Cost of one SMS part as configured (messaging_settings.cost_per_message_sms). */
export async function getCampaignSettings(db: PoolClient) {
  const { rows } = await db.query(`SELECT messaging_enabled, cost_per_message_sms::float8 AS cost,
    click_url IS NOT NULL AS linked FROM public.messaging_settings LIMIT 1`);
  return { messagingEnabled: rows[0]?.messaging_enabled ?? false, smsCost: rows[0]?.cost ?? 100, withLink: rows[0]?.linked ?? false };
}

export async function decideCampaign(db: PoolClient, campaignId: string, approve: boolean, note: string | null) {
  await db.query('SELECT public.decide_campaign($1, $2, $3)', [campaignId, approve, note]);
}

/** Queue messages for the treatment group. Returns why nothing was queued, if so. */
export async function dispatchCampaign(db: PoolClient, campaignId: string): Promise<string | null> {
  const { rows } = await db.query('SELECT public.dispatch_campaign($1) AS r', [campaignId]);
  return rows[0].r.dispatched ? null : rows[0].r.reason;
}

export const DISPATCH_NOTICE: Record<string, string> = {
  kill_switch: 'ارسال پیام برای این فروشگاه خاموش است (کلید قطع اضطراری). ابتدا ارسال را در تنظیمات فعال کنید.',
  quiet_hours: 'اکنون ساعت سکوت (۲۲ تا ۸) است؛ پیامی صف نشد. پس از ساعت ۸ دوباره تلاش کنید.',
  campaign_finished: 'این کمپین پایان یافته است.',
  regate_non_incremental_profit: 'ارسال نشد: با داده‌های امروز، سود اضافه مورد انتظار این مشوق دیگر مثبت نیست. کمپین تأییدشده می‌ماند و در هر اجرا دوباره بررسی می‌شود؛ اگر لازم نیست، آن را لغو کنید.',
  queued: 'پیام‌های گروه آزمون در صف ارسال قرار گرفتند. ارسال واقعی فقط وقتی انجام می‌شود که کلید سراسری MESSAGING_ENABLED هم روشن باشد.',
};

export const STATUS_META: Record<CampaignStatus, { label: string; tone: string }> = {
  draft: { label: 'پیش‌نویس', tone: 'info' },
  pending_approval: { label: 'در انتظار تأیید شما', tone: 'warning' },
  approved: { label: 'تأییدشده', tone: 'success' },
  rejected: { label: 'ردشده', tone: 'danger' },
  running: { label: 'در حال اجرا', tone: 'primary' },
  completed: { label: 'پایان‌یافته', tone: 'info' },
  measured: { label: 'سنجیده‌شده', tone: 'success' },
  cancelled: { label: 'لغوشده', tone: 'info' },
};

export const OBJECTIVE_LABEL: Record<string, string> = {
  winback: 'بازگرداندن مشتری', cross_sell: 'فروش مکمل', clearance: 'تخلیه موجودی',
  retention: 'نگهداشت', onboarding: 'خوشامد', replenishment: 'یادآوری خرید دوباره', cart_recovery: 'یادآوری سبد خرید', inquiry_conversion: 'پیگیری استعلام', new_arrivals: 'کالای تازه برای مشتریان ویژه',
};

export const CHANNEL_LABEL: Record<string, string> = { sms: 'پیامک', email: 'ایمیل', push: 'اعلان' };

export const OUTCOME_META: Record<Outcome, { label: string; tone: string }> = {
  positive: { label: 'سود اضافه مثبت (معنادار)', tone: 'success' },
  not_positive: { label: 'سود اضافه ثابت نشد', tone: 'danger' },
  insufficient_sample: { label: 'نمونه ناکافی', tone: 'warning' },
  pending: { label: 'پنجره سنجش باز است', tone: 'info' },
};

/** not_positive covers both a loss and a positive but uncertain estimate (0040): they read differently. */
export function campaignNextStep(outcome: string | null, delta: number | null): string {
  if (outcome === 'insufficient_sample') return 'مخاطبان برای سنجش اثر کافی نبودند. پیش از افزایش بودجه، اندازه گروه مقایسه را بازبینی کنید.';
  if (outcome === 'positive' && delta != null && delta > 0) return 'مقایسه دو گروه از سودآوری این اجرا پشتیبانی می‌کند. تکرار محدود را با هزینه و شرایط مشابه بررسی کنید.';
  if (outcome === 'not_positive') return delta != null && delta < 0
    ? 'برآورد سود پس از هزینه‌ها منفی است. پیش از تکرار، هزینه پیام و انتخاب مخاطبان را بازبینی کنید.'
    : 'شواهد سودآوری کافی نیست. پیش از افزایش بودجه، نتیجه یک آزمون محدود دیگر را ببینید.';
  return 'پس از پایان دوره و ثبت نتیجه، درباره تکرار تصمیم بگیرید.';
}

export function outcomeMeta(outcome: Outcome, delta: number | null | undefined): { label: string; tone: string } {
  if (outcome === 'not_positive' && Number(delta) > 0) return { label: 'نتیجه هنوز قطعی نیست', tone: 'warning' };
  if (outcome === 'not_positive') return { label: 'سود اضافه منفی', tone: 'danger' };
  return OUTCOME_META[outcome];
}

export const REASON_LABEL: Record<string, string> = {
  regate_non_incremental_profit: 'هنگام ارسال دوباره بررسی شد: با داده‌های امروز سود اضافه مورد انتظار مثبت نیست؛ ارسال نشد.',
  non_incremental_profit: 'سود اضافه مورد انتظار مثبت نیست؛ تخفیف فقط به مشتریانی می‌رسد که بدون آن هم می‌خریدند.',
  deadline_without_calendar_event: 'متن پیام مهلت یا فوریت دارد اما به رویداد واقعی آینده در تقویم وصل نیست.',
  fake_social_proof_or_timer: 'متن پیام آمار ساختگی یا شمارش معکوس دارد.',
  discount_above_max: 'درصد تخفیف از سقف مجاز فروشگاه بیشتر است.',
  no_treated_customers: 'هیچ مشتری‌ای برای این کمپین نماند (همه بیرون به‌خاطر رضایت یا سقف پیام، یا مخاطبی نبود)؛ سود تخفیف قابل سنجش نیست.',
};

export const TRIGGER_LABEL: Record<string, string> = {
  risk_score: 'امتیاز ریسک بالا', incentive: 'دارای مشوق یا تخفیف', large_discount: 'تخفیف بزرگ',
  bulk_audience: 'ارسال انبوه', sensitive_content: 'محتوای حساس',
  unproven_uplift: 'اثر تخفیف هنوز با کمپین سنجیده‌شده اثبات نشده',
  deadline_claim: 'متن پیام مهلت دارد (به رویداد تقویم وصل است)',
  owner_review: 'همیشه با تأیید مالک (کالای تازه برای مشتریان ویژه، پیام بازگشت از «پول خوابیده»، خبر پیش‌فروش)',
};
