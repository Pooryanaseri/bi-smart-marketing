import type { PoolClient } from 'pg';

/** Referral engine (migration 0031, PDF §9). All rules are in SQL; this module reads and forwards. */
export const REFERRAL_STATUS: Record<string, { label: string; tone: string }> = {
  review: { label: 'منتظر بازبینی', tone: 'warning' }, registered: { label: 'ثبت‌شده؛ منتظر خرید اول', tone: 'info' },
  qualified: { label: 'خرید اول انجام شد؛ در بازه مرجوعی', tone: 'info' }, rewarded: { label: 'پاداش داده شد', tone: 'success' },
  rejected: { label: 'ردشده', tone: 'danger' }, expired: { label: 'منقضی', tone: 'neutral' }, reversed: { label: 'برگشت خورد (مرجوعی)', tone: 'danger' },
};
export const INELIGIBLE_FA: Record<string, string> = {
  too_few_orders: 'کمتر از دو خرید موفق', satisfaction_below_threshold: 'رضایت کمتر از آستانه', unresolved_complaint: 'شکایت حل‌نشده',
  opted_out_or_no_consent: 'بدون رضایت پیامک یا خارج از بازاریابی', fraud_flag: 'پرچم تقلب', erased: 'داده حذف شده',
};
export const FRAUD_FA: Record<string, string> = {
  same_phone_as_referrer: 'همان شماره معرف', same_email_as_referrer: 'همان ایمیل معرف', phone_shared_with_another_customer: 'شماره مشترک با مشتری دیگر',
  referee_already_a_buyer: 'معرفی‌شده قبلاً خرید کرده', many_referrals_in_7_days: 'معرفی‌های زیاد در ۷ روز', referrer_not_eligible: 'معرف واجد شرایط نیست',
};

export async function getReferralView(db: PoolClient, customerId: string, asOf: string) {
  const c = (await db.query('SELECT seller_id, referral_code, referred_by_customer_id FROM public.customers WHERE id = $1', [customerId])).rows[0];
  if (!c) return null;
  const why: string[] = (await db.query('SELECT app.referral_ineligibility($1, $2, $3::date) AS r', [c.seller_id, customerId, asOf])).rows[0].r;
  const made = (await db.query(
    `SELECT r.id, r.status, r.fraud_score, r.fraud_reasons, r.reward_for_referrer, r.created_at, cu.code AS referee_code
       FROM public.referral_logs r JOIN public.customers cu ON cu.id = r.referee_id
      WHERE r.referrer_id = $1 ORDER BY r.created_at DESC LIMIT 20`, [customerId])).rows;
  const by = (await db.query(
    `SELECT r.status, cu.code AS referrer_code FROM public.referral_logs r JOIN public.customers cu ON cu.id = r.referrer_id
      WHERE r.referee_id = $1`, [customerId])).rows[0] ?? null;
  const invite = (await db.query(
    "SELECT status, created_at FROM public.smart_suggestions WHERE customer_id = $1 AND suggestion_type = 'referral_invite' ORDER BY created_at DESC LIMIT 1",
    [customerId])).rows[0] ?? null;
  return { code: c.referral_code as string | null, ineligible: why, referrals: made, referredBy: by, invite };
}

export const inviteReferral = async (db: PoolClient, customerId: string, asOf: string | null) =>
  (await db.query('SELECT public.invite_referral($1, $2::date) AS r', [customerId, asOf])).rows[0].r;
export const registerReferral = async (db: PoolClient, refereeId: string, code: string, key: string) =>
  (await db.query('SELECT public.register_referral($1, $2, $3) AS r', [refereeId, code, key])).rows[0].r;
export const decideReferral = async (db: PoolClient, id: string, approve: boolean, note: string | null) =>
  (await db.query('SELECT public.decide_referral($1, $2, $3) AS r', [id, approve, note])).rows[0].r;
